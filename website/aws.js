document.addEventListener('DOMContentLoaded', function() {
 fetch(`${window.API_BASE_URL}/update`)
     .then(response => response.json())
     .then(data => displayNews(data))
     .catch(error => console.error('Error fetching news:', error));
});

// Builds the elements with textContent (not innerHTML), so text coming from
// the RSS feed can never be interpreted as HTML/JS.
function displayNews(newsItems) {
 const container = document.getElementById('posts-container');
 newsItems.forEach(item => {
     const newsElement = document.createElement('div');

     const title = document.createElement('h3');
     title.textContent = item.Title;

     const summary = document.createElement('p');
     summary.textContent = item.Summary;

     const link = document.createElement('a');
     link.href = item.Link;
     link.target = '_blank';
     link.rel = 'noopener noreferrer';
     link.textContent = 'Read more';

     newsElement.append(title, summary, link);
     container.appendChild(newsElement);
 });
}
